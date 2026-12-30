import com.structurizr.Workspace;
import com.structurizr.dsl.Features;
import com.structurizr.dsl.StructurizrDslParser;
import com.structurizr.dsl.StructurizrDslParserException;
import com.structurizr.model.*;
import com.structurizr.view.*;

import java.io.File;
import java.io.PrintStream;
import java.util.*;

/** Prints what Structurizr makes of files: their views and what is in the static ones. */
public class Dump {
    static String word(String s) {
        return s == null ? "" : s.replace("\\", "\\\\").replace("\n", "\\n").replace("\t", " ");
    }

    static String path(Element e) {
        return (e.getParent() == null ? "" : path(e.getParent()) + "/") + word(e.getName());
    }

    static String element(Element e) {
        String group = e instanceof GroupableElement g ? g.getGroup() : null;
        String technology = e instanceof Container c ? c.getTechnology() : e instanceof Component c ? c.getTechnology() : null;
        List<String> tags = new ArrayList<>(e.getTagsAsSet());
        return String.join("\t", "  E " + e.getClass().getSimpleName(), path(e), word(group), word(e.getDescription()), word(technology),
            word(String.join(",", tags)));
    }

    static String relationship(Relationship r) {
        return String.join("\t", "  R " + path(r.getSource()), path(r.getDestination()), word(r.getDescription()), word(r.getTechnology()));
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
                parser.parse(file);
                workspace = parser.getWorkspace();
                boolean made = workspace.getViews().isEmpty();
                if (made) workspace.getViews().createDefaultViews();
                List<View> views = new ArrayList<>(workspace.getViews().getViews());
                views.sort(Comparator.comparingInt(View::getOrder));
                String first = workspace.getViews().getConfiguration().getDefaultView();
                for (View view : views) {
                    String key = made || view.isGeneratedKey() ? "" : view.getKey();
                    out.println(String.join("\t", "VIEW " + view.getClass().getSimpleName(), word(key), word(view.getName()), word(view.getTitle()),
                        word(view.getDescription()), view.getKey().equals(first) ? "default" : ""));
                    if (!(view instanceof StaticView its)) continue;
                    List<String> lines = new ArrayList<>();
                    its.getElements().forEach(e -> lines.add(element(e.getElement())));
                    its.getRelationships().forEach(r -> lines.add(relationship(r.getRelationship())));
                    Collections.sort(lines);
                    lines.forEach(out::println);
                }
            } catch (Throwable t) {
                out.println("ERROR " + (t instanceof StructurizrDslParserException e ? e.getLineNumber() : 0));
                System.err.println(name + ": " + t.getMessage());
            }
        }
    }
}
