import com.structurizr.Workspace;
import com.structurizr.dsl.Features;
import com.structurizr.dsl.StructurizrDslParser;
import com.structurizr.dsl.StructurizrDslParserException;
import com.structurizr.model.*;
import com.structurizr.view.*;

import java.io.File;
import java.io.PrintStream;
import java.util.*;

/** Prints what Structurizr makes of files: their views and what is in them. */
public class Dump {
    static String word(String s) {
        return s == null ? "" : s.replace("\\", "\\\\").replace("\n", "\\n").replace("\t", " ");
    }

    static String path(Element e) {
        String number = e instanceof StaticStructureElementInstance i ? "#" + i.getInstanceId() : "";
        return (e.getParent() == null ? "" : path(e.getParent()) + "/") + word(e.getName()) + number;
    }

    static String element(Element e) {
        String group = e instanceof GroupableElement g ? g.getGroup() : null;
        String technology = e instanceof Container c ? c.getTechnology() : e instanceof Component c ? c.getTechnology()
            : e instanceof DeploymentNode n ? n.getTechnology() : e instanceof InfrastructureNode n ? n.getTechnology() : null;
        String count = e instanceof DeploymentNode n ? "\tx" + n.getInstances() : "";
        List<String> tags = new ArrayList<>(e.getTagsAsSet());
        // "One," is one tag for znotes.
        tags.removeIf(String::isEmpty);
        return String.join("\t", "  E " + e.getClass().getSimpleName(), path(e), word(group), word(e.getDescription()), word(technology),
            word(String.join(",", tags))) + count;
    }

    static String relationship(Relationship r) {
        return String.join("\t", "  R " + path(r.getSource()), path(r.getDestination()), word(r.getDescription()), word(r.getTechnology()));
    }

    static String step(RelationshipView v) {
        Relationship r = v.getRelationship();
        // `a -> b {`: this version takes `{` for a description, and znotes does not.
        boolean none = v.getDescription() == null || v.getDescription().isEmpty() || v.getDescription().equals("{");
        String description = none ? r.getDescription() : v.getDescription();
        String sign = Boolean.TRUE.equals(v.isResponse()) ? "<" : ">";
        return String.join("\t", "  S " + word(v.getOrder()), path(r.getSource()), sign, path(r.getDestination()), word(description), word(r.getTechnology()));
    }

    /** The page of Structurizr: an instance has the tags of its element, a relationship those of the one it follows from. */
    static boolean hasTag(ModelItem item, Set<String> tags) {
        for (ModelItem i = item; i != null; ) {
            if (!Collections.disjoint(i.getTagsAsSet(), tags)) return true;
            i = i instanceof StaticStructureElementInstance e ? e.getElement()
                : i instanceof Relationship r && r.getLinkedRelationshipId() != null ? r.getModel().getRelationship(r.getLinkedRelationshipId()) : null;
        }
        return false;
    }

    static List<String> content(View view) {
        // znotes does not draw them.
        if (view instanceof CustomView) return List.of();
        FilteredView filter = view instanceof FilteredView f ? f : null;
        if (!((filter == null ? view : filter.getView()) instanceof ModelView its)) return List.of();
        List<Element> elements = new ArrayList<>(its.getElements().stream().map(ElementView::getElement).toList());
        List<RelationshipView> relationships = new ArrayList<>(its.getRelationships());
        // The page does both, not the library: it filters, and it does not draw nodes with nothing in them.
        if (filter != null) {
            boolean stay = filter.getMode() == FilterMode.Include;
            elements.removeIf(e -> !(e instanceof DeploymentNode) && hasTag(e, filter.getTags()) != stay);
            relationships.removeIf(r -> hasTag(r.getRelationship(), filter.getTags()) != stay);
        }
        Set<Element> full = new HashSet<>();
        for (Element e : elements) {
            if (e instanceof DeploymentNode) continue;
            for (Element around = e; around != null; around = around.getParent()) full.add(around);
        }
        elements.removeIf(e -> !full.contains(e));
        relationships.removeIf(r -> !elements.contains(r.getRelationship().getSource()) || !elements.contains(r.getRelationship().getDestination()));
        List<String> lines = new ArrayList<>();
        elements.forEach(e -> lines.add(element(e)));
        relationships.forEach(r -> lines.add(view instanceof DynamicView ? step(r) : relationship(r.getRelationship())));
        Collections.sort(lines);
        return lines;
    }

    public static void main(String[] files) {
        // The libraries write their remarks to the standard output.
        PrintStream out = System.out;
        System.setOut(System.err);
        for (String name : files) {
            File file = new File(name);
            out.println("FILE " + file.getParentFile().getName() + "/" + file.getName());
            Workspace workspace;
            try {
                StructurizrDslParser parser = new StructurizrDslParser();
                // Otherwise the result depends on the computer.
                parser.getFeatures().disable(Features.ENVIRONMENT);
                // The examples do not use these.
                for (String unused : List.of(Features.PLUGINS, Features.SCRIPTS, Features.HTTP, Features.HTTPS, Features.DOCUMENTATION,
                    Features.DECISIONS, Features.COMPONENT_FINDER)) parser.getFeatures().disable(unused);
                parser.parse(file);
                workspace = parser.getWorkspace();
                boolean made = workspace.getViews().isEmpty();
                if (made) workspace.getViews().createDefaultViews();
                List<View> views = new ArrayList<>(workspace.getViews().getViews());
                views.sort(Comparator.comparingInt(View::getOrder));
                String first = workspace.getViews().getConfiguration().getDefaultView();
                // The page does not have those that others are filtered from.
                List<View> bases = views.stream().map(v -> v instanceof FilteredView f ? f.getView() : null).filter(Objects::nonNull).toList();
                views.removeAll(bases);
                for (View view : views) {
                    String title = view.getTitle(), text = view.getDescription();
                    if (view instanceof FilteredView f) {
                        if (word(title).isEmpty()) title = f.getView().getTitle();
                        if (word(text).isEmpty()) text = f.getView().getDescription();
                    }
                    String key = made || view.isGeneratedKey() ? "" : view.getKey();
                    out.println(String.join("\t", "VIEW " + view.getClass().getSimpleName(), word(key), word(view.getName()), word(title),
                        word(text), view.getKey().equals(first) ? "default" : ""));
                    content(view).forEach(out::println);
                }
            } catch (Throwable t) {
                out.println("ERROR " + (t instanceof StructurizrDslParserException e ? e.getLineNumber() : 0));
                System.err.println(name + ": " + t.getMessage());
            }
        }
    }
}
